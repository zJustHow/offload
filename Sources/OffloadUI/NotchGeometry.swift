import AppKit
import CoreGraphics
import Foundation

/// The notch's location in screen coordinates (AppKit's bottom-left origin).
public struct NotchGeometry: Equatable, Sendable {
    public var screenFrame: CGRect
    /// The notch, or a pill-sized stand-in at the top center on a Mac without one.
    public var rect: CGRect
    public var hasHardwareNotch: Bool

    public var width: CGFloat { rect.width }
    public var height: CGFloat { rect.height }

    /// Derives the notch from `NSScreen`'s top safe-area inset and `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`.
    /// Sizes vary by model and scaling, so nothing is hard-coded: width is the gap between the areas, height the max.
    public static func compute(screenFrame: CGRect, safeAreaTop: CGFloat, topLeft: CGRect?, topRight: CGRect?) -> NotchGeometry {
        if safeAreaTop > 0, let left = topLeft, let right = topRight {
            let notchWidth = max(0, right.minX - left.maxX)
            let height = max(safeAreaTop, left.height, right.height)
            return NotchGeometry(
                screenFrame: screenFrame,
                rect: CGRect(x: left.maxX, y: screenFrame.maxY - height, width: notchWidth, height: height),
                hasHardwareNotch: notchWidth > 0)
        }
        // No notch: a notch-sized stand-in centered at the top edge.
        let w: CGFloat = 190, h: CGFloat = 30
        return NotchGeometry(
            screenFrame: screenFrame, rect: CGRect(x: screenFrame.midX - w / 2, y: screenFrame.maxY - h, width: w, height: h), hasHardwareNotch: false)
    }

    /// Returns whether `point` (screen coordinates) is within `slop` points of the notch.
    public func contains(_ point: CGPoint, slop: CGFloat = 6) -> Bool { rect.insetBy(dx: -slop, dy: -slop).contains(point) }
}

/// The surface's size and shape per phase, as pure (testable) functions.
public enum NotchLayout {
    /// Maximum answer height below the notch; taller answers scroll.
    public static let maxAnswerHeight: CGFloat = 380
    /// Answer height below the notch excluding the text: 8 pt above it, 8 pt before the footer, the footer buttons,
    /// 14 pt bottom padding, and a few points of slack.
    static let answerChrome: CGFloat = 64
    /// The answer's type, shared with the view so measurement matches drawing.
    public static let answerFontSize: CGFloat = 15, answerLineSpacing: CGFloat = 3

    /// Whether the surface fades into glass at the bottom: whenever open. Hidden, it stays black to merge with the
    /// notch.
    public static func fadesToGlass(phase: NotchModel.Phase) -> Bool { phase != .hidden }

    /// Whether the phase shows a text field, and so a caret: `input` and `question`.
    public static func hasTextField(phase: NotchModel.Phase) -> Bool { phase == .input || phase == .question }

    /// Height the suggestion chips add under the input.
    public static let suggestionRow: CGFloat = 34

    /// Maximum open-surface width, leaving room around it in the panel.
    public static let maxWidth: CGFloat = 600

    /// Returns notch width + `margin`, clamped to `minimum`...`maxWidth`, so the shoulders clear any cutout equally.
    /// Each margin is `minimum` - 185 pt (a 14-inch MacBook Pro's notch at default scaling).
    static func width(_ minimum: CGFloat, margin: CGFloat, notch: CGSize) -> CGFloat {
        min(max(minimum, notch.width + margin), maxWidth)
    }

    /// Returns the surface size for `phase`; hidden is the notch itself, open heights extend below the notch's depth.
    /// `steps` is the trail row count, `planLines` 0 for non-plan approvals, `answer` the text to measure, `suggestions`
    /// the chips under the input.
    public static func size(phase: NotchModel.Phase, notch: CGSize, steps: Int = 0, answer: String = "", checklist: Int = 0, planLines: Int = 0,
                            options: Int = 0, suggestions: Int = 0) -> CGSize {
        let top = notch.height
        switch phase {
        case .hidden: return CGSize(width: notch.width, height: notch.height)
        // The field (8 pt under the notch, 46 tall, 14 pt bottom padding) plus 2 pt of glass; chips add a 26-pt row
        // and 8 pt above it.
        case .input: return CGSize(width: width(500, margin: 315, notch: notch), height: top + 70 + (suggestions > 0 ? suggestionRow : 0))
        case .thinking: return CGSize(width: width(420, margin: 235, notch: notch), height: top + 52)
        case .working:
            let list = checklist > 0 ? 8 + 20 * CGFloat(min(checklist, NotchModel.maxChecklistRows)) : 0
            return CGSize(width: width(480, margin: 295, notch: notch), height: top + 50 + 20 * CGFloat(min(steps, NotchModel.maxTrailRows)) + list)
        case .confirm:
            return CGSize(width: width(480, margin: 295, notch: notch), height: planLines > 0 ? top + 124 + 22 * CGFloat(min(planLines, NotchModel.maxPlanLines)) : top + 168)
        case .question:
            return CGSize(width: width(480, margin: 295, notch: notch), height: top + 118 + 34 * CGFloat(min(options, NotchModel.maxOptions)))
        case .error: return CGSize(width: width(440, margin: 255, notch: notch), height: top + 84)
        case .prompt: return CGSize(width: width(480, margin: 295, notch: notch), height: top + 132)
        case .answer:
            return CGSize(width: answerWidth(notch: notch), height: top + min(maxAnswerHeight, answerContentHeight(answer, notch: notch)))
        }
    }

    static func answerWidth(notch: CGSize) -> CGFloat { width(540, margin: 355, notch: notch) }

    /// Returns the height below the notch needed to show all of `answer`, at least two lines.
    static func answerContentHeight(_ answer: String, notch: CGSize) -> CGFloat {
        let textWidth = answerWidth(notch: notch) - 2 * sideInset(phase: .answer, notchHeight: notch.height)
        let twoLines = 2 * lineHeight + answerLineSpacing
        return answerChrome + max(twoLines, textHeight(answer, width: textWidth))
    }

    /// Whether `answer` exceeds `maxAnswerHeight` and must scroll.
    public static func answerScrolls(_ answer: String, notch: CGSize) -> Bool {
        answerContentHeight(answer, notch: notch) > maxAnswerHeight
    }

    private static let answerFont = NSFont.systemFont(ofSize: answerFontSize)
    private static let lineHeight = ceil(answerFont.ascender) + ceil(-answerFont.descender) + ceil(answerFont.leading)
    private static let answerAttributes: [NSAttributedString.Key: Any] = {
        // SwiftUI rounds each line height up to whole points where AppKit keeps the fraction. Pinning the line
        // height keeps the measurement in step with drawing; otherwise the last line can be clipped.
        let style = NSMutableParagraphStyle(); style.lineSpacing = answerLineSpacing
        style.minimumLineHeight = lineHeight; style.maximumLineHeight = lineHeight
        return [.font: answerFont, .paragraphStyle: style]
    }()

    /// Single-entry cache: the size is read on every mouse move and several times per frame.
    private final class LastMeasure: @unchecked Sendable {
        let lock = NSLock()
        var key: (text: String, width: CGFloat)?
        var height: CGFloat = 0
    }
    private static let lastMeasure = LastMeasure()

    /// Returns the height of `text` laid out at `width` in the answer's type.
    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        guard !text.isEmpty, width > 0 else { return 0 }
        let memo = lastMeasure
        memo.lock.lock(); defer { memo.lock.unlock() }
        if let key = memo.key, key.width == width, key.text == text { return memo.height }
        let s = NSAttributedString(string: text, attributes: answerAttributes)
        let r = s.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        memo.key = (text, width); memo.height = ceil(r.height)
        return memo.height
    }

    /// Returns the content inset from the straight sides: top radius + 12, so it scales with the notch's depth.
    public static func sideInset(phase: NotchModel.Phase, notchHeight: CGFloat) -> CGFloat {
        radii(phase: phase, notchHeight: notchHeight).top + 12
    }

    /// Returns top (concave) and bottom radii, proportional to the notch's depth so the shape is the same on every
    /// Mac. Hidden approximates the hardware corner (about a third of the height) so the surface merges with it.
    public static func radii(phase: NotchModel.Phase, notchHeight: CGFloat = 32) -> (top: CGFloat, bottom: CGFloat) {
        let h = notchHeight
        switch phase {
        case .hidden: let r = h / 3; return (max(r - 4, 0), r)
        case .thinking, .error: return (h * 0.25, h * 0.6875)
        default: return (h * 0.3125, h * 0.875)
        }
    }
}
